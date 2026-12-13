import Foundation
import SwiftStateTree

/// The error code and message an action or a join failure is answered with.
enum AdapterErrorMapping {
    /// Map action error to error code and message.
    static func mapActionError(_ error: Error, actionType: String) -> (code: ErrorCode, message: String) {
        if let landError = error as? LandError {
            switch landError {
            case .actionNotRegistered:
                return (.actionNotRegistered, "Action not registered: \(actionType)")
            default:
                return (.actionHandlerError, "\(error)")
            }
        } else {
            return (.actionHandlerError, "\(error)")
        }
    }

    /// A join failure's code and message, as the adapter's own join handler answered it. A
    /// `JoinError` is answered by its case, as `joinErrorResponse` answers it; any other error by
    /// its description, with a check for "full" in the text. Only `AdapterErrorMappingTests`
    /// calls it since the adapter's join frame was removed (#1333 PR C, D1); C-3 deletes it.
    static func mapJoinFailure(_ error: Error) -> (ErrorCode, String) {
        if let joinError = error as? JoinError { return joinErrorResponse(joinError) }
        if error.localizedDescription.localizedCaseInsensitiveContains("full") {
            return (.joinRoomFull, "Room is full")
        }
        return (.joinDenied, "\(error)")
    }

    /// The code and message a `JoinError` is answered with, the router's list. `JoinError` isn't `LocalizedError`, so its cases are
    /// matched here and never by their text.
    static func joinErrorResponse(_ joinError: JoinError) -> (ErrorCode, String) {
        switch joinError {
        case .roomIsFull:
            return (.joinRoomFull, "Land is full")
        case .levelTooLow(let required):
            return (.joinDenied, "Level too low (required: \(required))")
        case .banned:
            return (.joinDenied, "You are banned from this land")
        case .custom(let message):
            return (.joinDenied, message)
        case .alreadyJoined:
            return (.joinAlreadyJoined, "Already joined: retry after the earlier session ends")
        case .landShuttingDown:
            // The land started its destruction during this join, or its previous instance has
            // not finished destruction yet: a later join gets a fresh instance for the same ID.
            return (.joinDenied, "Land is shutting down, retry the join")
        case .superseded:
            // A newer join of the same player replaced this one, or a leave removed it, before
            // its OnJoin applied; or a later join arrived while this one kicked the old session
            // (the fence). The newer session is the player's.
            return (.joinDenied, "Join superseded by a newer join of the player")
        }
    }
}
