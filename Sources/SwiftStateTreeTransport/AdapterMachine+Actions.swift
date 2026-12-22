import Foundation
import SwiftStateTree
import SwiftStateTurns

extension AdapterMachine {
    /// Travels with the request and result. The model holds only the connection and phase data.
    package struct ActionContext: Sendable {
        let sessionID: SessionID
        let requestID: String
        let envelope: ActionEnvelope
        let playerID: PlayerID
        let clientID: ClientID
        let ticket: SenderTicket
        let start: ContinuousClock.Instant
    }

    /// Answers a pending action whose reader wasn't filed (`.actionSubmitted`).
    private struct ActionReaderNotFiled: Error {}

    @PlainData
    package struct ActionInstance {
        @PlainData
        package enum Phase {
            case submitting
            case awaiting(Int64)
        }

        let sessionID: SessionID
        var phase: Phase = .submitting
        var connectionEnded: Bool = false

        var awaiting: Bool {
            if case .awaiting = phase { return true }
            return false
        }
    }

    mutating func handleActions(_ input: Input, _ turn: inout Turn<AdapterMachine>) {
        switch input {
        case .actionReceived(let context):
            guard let caller = turn.input else { return }
            nextActionID += 1
            let id = nextActionID
            if !turn.isLive(.actionCompletions) { _ = turn.start(.actionCompletions) }
            turn.start(.action(id))
            guard let request = turn.request(.actionSubmit(id, context), for: .action(id)) else {
                turn.end(.action(id))
                turn.reply(to: caller, .success(false))
                return
            }
            actions[id] = ActionInstance(sessionID: context.sessionID)
            actionsBySession[context.sessionID, default: []].insert(id)
            turn.reply(to: caller, .success(true), after: request)

        case let .actionSubmitted(id, context, submission):
            switch submission {
            case .success(.pending(let sequence)):
                actions[id]?.phase = .awaiting(sequence)
                // Even an abandoned submission needs its slot read. Ending in this step
                // launches the worker cancelled, so the keeper also cancels the job.
                guard turn.request(.actionAwait(id, context, sequence), for: .action(id)) != nil else {
                    // No order of events comes here: a submission steps only while its request is
                    // open (`TurnActor.complete`), and a key's end closes its requests. If a later
                    // change breaks that, debug builds stop. A release build loses this one action,
                    // not every land on the server: its client gets a failure, under a key that is
                    // live, and its record goes.
                    assertionFailure("AdapterMachine: a pending action's reader wasn't filed (#1729)")
                    answerAction(id, context, .failure(ActionReaderNotFiled()), for: .actionCompletions, &turn)
                    return
                }
                if actions[id]?.connectionEnded == true { retireAction(id, &turn) }
            case .success(.completed(let response)):
                answerAction(id, context, .success(response), &turn)
            case .failure(let error):
                answerAction(id, context, .failure(error), &turn)
            }

        case let .actionResult(id, context, outcome):
            answerAction(id, context, outcome, &turn)
            turn.emit(.actionFinished, for: .actionCompletions)
        case .actionEncodingFailed(let failure):
            turn.run(.landFailureSubmit(failure))
        default:
            break
        }
    }

    private mutating func answerAction(
        _ id: UInt64, _ context: ActionContext, _ outcome: Result<InputOutcome, any Error>,
        for key: Key? = nil, _ turn: inout Turn<AdapterMachine>
    ) {
        let key = key ?? .action(id)
        // Encoding itself can close the land's output gate. Fence it as well as the send.
        if let instance = actions[id], !instance.connectionEnded, turn.isLive(key) {
            turn.emit(.actionAnswer(context, outcome), for: key)
        }
        retireAction(id, &turn)
    }

    private mutating func retireAction(_ id: UInt64, _ turn: inout Turn<AdapterMachine>) {
        guard removeAction(id) else { return }
        turn.end(.action(id))
    }

    /// The model part of an action's retirement: false when it was gone already.
    @discardableResult
    private mutating func removeAction(_ id: UInt64) -> Bool {
        guard let instance = actions.removeValue(forKey: id) else { return false }
        actionsBySession[instance.sessionID]?.remove(id)
        if actionsBySession[instance.sessionID]?.isEmpty == true {
            actionsBySession.removeValue(forKey: instance.sessionID)
        }
        return true
    }

    /// A disconnect's apply (#546 B3-1c PR 4, plan D3.2), with no turn: marks every action of
    /// the session `connectionEnded`, so none answers from here on, and retires the awaiting
    /// ones from the model now. Their keys are returned for the commit to end in its own step
    /// (#1679 `endingKeys`). A submitting action keeps its key until its submission arrives,
    /// which retires it (`.actionSubmitted`).
    mutating func retireActionsForDisconnect(_ sessionID: SessionID) -> (ended: Int, keys: [Key]) {
        let ids = actionsBySession[sessionID]?.sorted() ?? []
        var keys: [Key] = []
        for id in ids {
            actions[id]?.connectionEnded = true
            guard actions[id]?.awaiting == true else { continue }
            removeAction(id)
            keys.append(.action(id))
        }
        return (ids.count, keys)
    }

    /// A submit stays live until it reports whether there is a slot to consume.
    mutating func endActions(_ sessionID: SessionID, _ turn: inout Turn<AdapterMachine>) -> Int {
        let ids = actionsBySession[sessionID]?.sorted() ?? []
        for id in ids {
            actions[id]?.connectionEnded = true
            if actions[id]?.awaiting == true { retireAction(id, &turn) }
        }
        return ids.count
    }
}
