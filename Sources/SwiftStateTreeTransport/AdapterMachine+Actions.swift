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

    @PlainData
    package struct ActionInstance {
        @PlainData
        package enum Phase {
            case submitting
            case awaiting(Int64)
        }

        let sessionID: SessionID
        let requestID: String
        let typeName: String
        let handleStart: TurnInstant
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
                turn.reply(to: caller, .success(false))
                return
            }
            actions[id] = ActionInstance(
                sessionID: context.sessionID, requestID: context.requestID,
                typeName: context.envelope.typeIdentifier, handleStart: turn.now
            )
            actionsBySession[context.sessionID, default: []].insert(id)
            turn.reply(to: caller, .success(true), after: request)

        case let .actionSubmitted(id, context, submission):
            switch submission {
            case .success(.pending(let sequence)):
                actions[id]?.phase = .awaiting(sequence)
                // Even an abandoned submission needs its slot read. Ending in this step
                // launches the worker cancelled, so the keeper also cancels the job.
                _ = turn.request(.actionAwait(id, context, sequence), for: .action(id))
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
        _ turn: inout Turn<AdapterMachine>
    ) {
        // Encoding itself can close the land's output gate. Fence it as well as the send.
        if let instance = actions[id], !instance.connectionEnded, turn.isLive(.action(id)) {
            turn.emit(.actionAnswer(context, outcome), for: .action(id))
            if case .success = outcome { turn.run(.actionProfile(context.start)) }
        }
        retireAction(id, &turn)
    }

    private mutating func retireAction(_ id: UInt64, _ turn: inout Turn<AdapterMachine>) {
        guard let instance = actions.removeValue(forKey: id) else { return }
        actionsBySession[instance.sessionID]?.remove(id)
        if actionsBySession[instance.sessionID]?.isEmpty == true {
            actionsBySession.removeValue(forKey: instance.sessionID)
        }
        turn.end(.action(id))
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
